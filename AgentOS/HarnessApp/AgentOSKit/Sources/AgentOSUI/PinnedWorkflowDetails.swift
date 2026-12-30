import AgentOSCore
import SwiftUI

struct PinnedWorkflowDetails: View {
    let comparison: WorkflowComparison

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Pinned workflow settings").font(.headline)
            ForEach(comparison.rows) { row in
                Text(row.description)
                    .textSelection(.enabled)
            }
        }
        .padding(.top, 8)
    }
}

struct WorkflowComparison {
    struct Row: Identifiable {
        let label: String
        let value: String
        var originallyPinned: String? = nil
        var current: String? = nil

        var id: String { label }
        var description: String {
            var text = "\(label): \(value)"
            if let originallyPinned { text += " (pinned: \(originallyPinned))" }
            if let current { text += " (current: \(current)) - differs" }
            return text
        }
    }

    let pinned: RequirementWorkflowSettings
    let effective: Policy
    let current: RequirementWorkflowSettings?

    var rows: [Row] {
        let effectiveReview = effective.review
        var rows: [Row] = []
        func add(_ label: String, _ value: String?, _ now: String?, pinned original: String? = nil) {
            let unset = "Not set"
            rows.append(Row(label: label, value: value ?? unset, originallyPinned: original,
                            current: current != nil && value != now ? now ?? unset : nil))
        }
        add("review.level", effectiveReview.level.rawValue, current?.reviewLevel.rawValue,
            pinned: effectiveReview.level != pinned.reviewLevel ? pinned.reviewLevel.rawValue : nil)
        let areas = Set(effectiveReview.areas.keys).union(current?.reviewAreas.keys.map { $0 } ?? [])
        for area in areas.sorted() {
            let applied = effectiveReview.areas[area]
            let original = pinned.reviewAreas[area]
            add("Review area \(area)", applied?.rawValue, current?.reviewAreas[area]?.rawValue,
                pinned: applied != original ? original?.rawValue ?? "Not set" : nil)
        }
        add("review.maxRounds", String(pinned.reviewMaxRounds), current.map { String($0.reviewMaxRounds) })
        add("Review model", pinned.reviewerModel, current?.reviewerModel)
        add("Guesswork", effective.guesswork.rawValue, current?.guesswork.rawValue,
            pinned: effective.guesswork != pinned.guesswork ? pinned.guesswork.rawValue : nil)
        add("Pipeline", pinned.pipeline.rawValue, current?.pipeline.rawValue)
        let currentPolicy = current?.workflowPolicy
        for tier in LeafTier.allCases {
            let applied = effective.pipeline(for: tier)
            let now = currentPolicy?.pipeline(for: tier)
            if applied != pinned.pipeline || now != current?.pipeline {
                add("Pipeline (\(tier.rawValue))", applied.rawValue, now?.rawValue)
            }
        }
        add("Leaf test layout", effective.leafTestLayout.rawValue, current?.leafTestLayout.rawValue)
        let instructions = pinned.reviewInstructions
        let currentInstructions = current?.reviewInstructions
        func summary(_ file: PinnedReviewInstructions?) -> String {
            file.map { "\($0.path) [SHA-256 \($0.sha256.prefix(8))]" } ?? "Not set"
        }
        let instructionsDiffer = instructions?.path != currentInstructions?.path
            || instructions?.sha256 != currentInstructions?.sha256
        rows.append(Row(label: "Review instructions", value: summary(instructions),
                        current: current != nil && instructionsDiffer ? summary(currentInstructions) : nil))
        for role in AgentRole.allCases {
            let pin = pinned.agentRuns[role.rawValue]
            let now = current?.agentRuns[role.rawValue]
            guard pin != nil || now != nil else { continue }
            add("\(role.title.capitalized) model", pin?.model, now?.model)
            add("\(role.title.capitalized) effort", pin?.effort, now?.effort)
        }
        return rows
    }
}

extension HarnessViewModel {
    func workflowComparison(for node: NodeState) -> WorkflowComparison? {
        guard let pin = node.requirementWorkflowPin else { return nil }
        var currentPolicy = policy?.policy ?? Policy()
        if let currentWorkflowSettings { currentPolicy.leafTestLayout = currentWorkflowSettings.leafTestLayout }
        return WorkflowComparison(pinned: pin.settings, effective: node.workflowPolicy(over: currentPolicy),
                                  current: currentWorkflowSettings)
    }

    var olderWorkflowCount: Int {
        guard currentWorkflowSettings != nil else { return 0 }
        return state.roots.count { root in
            let status = state.status(of: root)
            return status != "Done" && status != "Closed"
                && workflowComparison(for: root)?.rows.contains { $0.current != nil } == true
        }
    }
}
