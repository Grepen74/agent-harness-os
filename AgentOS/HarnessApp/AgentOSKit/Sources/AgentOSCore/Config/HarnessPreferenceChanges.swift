import Foundation

extension HarnessSettingEdit {
    func applyChanges(to settings: inout HarnessSettings) throws(Rejection) -> [SettingsAuditChange] {
        guard case .preferences(let before, let after) = self else {
            return try self.apply(to: &settings).map { [$0] } ?? []
        }

        var changes: [SettingsAuditChange] = []
        func apply<Value: Equatable>(_ field: KeyPath<HarnessSettings, Value>,
                                     as makeEdit: (Value, Value) -> HarnessSettingEdit) throws(Rejection) {
            let old = before[keyPath: field], new = after[keyPath: field]
            if old != new, let change = try makeEdit(old, new).apply(to: &settings) { changes.append(change) }
        }
        try apply(\.maxAttempts, as: HarnessSettingEdit.maxAttempts(from:to:))
        try apply(\.maxReworks, as: HarnessSettingEdit.maxReworks(from:to:))
        try apply(\.maxAgentRuns, as: HarnessSettingEdit.maxAgentRuns(from:to:))
        try apply(\.maxParallelAgents, as: HarnessSettingEdit.maxParallelAgents(from:to:))
        try apply(\.landingBatchSize, as: HarnessSettingEdit.landingBatchSize(from:to:))
        try apply(\.review.reviewer.command, as: HarnessSettingEdit.reviewerCommand(from:to:))

        func update<Value: Equatable>(_ name: String, _ field: WritableKeyPath<HarnessSettings, Value>,
                                      render: (Value) -> String = { String(describing: $0) }) throws(Rejection) {
            let old = before[keyPath: field], new = after[keyPath: field]
            guard old != new else { return }
            guard settings[keyPath: field] == old else {
                throw Rejection(reason: "\(name) has changed since this edit was drafted. Refresh settings and try again.")
            }
            settings[keyPath: field] = new
            changes.append(.value(name: name, oldValue: render(old), newValue: render(new)))
        }
        try update("pullRequests", \.pullRequests)
        try update("avoidOverlappingWork", \.avoidOverlappingWork)
        try update("offeredSignals", \.offeredSignals, render: { $0.map(\.label).sorted().joined(separator: ", ") })
        try update("guesswork", \.guesswork)
        try update("pipeline", \.pipeline)
        try update("agentGuard", \.agentGuard)
        try update("agents.network", \.agents.network, render: { values in
            values.keys.sorted().compactMap { role in
                values[role].map { "\(role): \($0.hostList.isEmpty ? "none" : $0.hostList)" }
            }.joined(separator: "; ")
        })
        try update("review.level", \.review.level)
        try update("review.reviewer.type", \.review.reviewer.type)
        try update("review.reviewer.model", \.review.reviewer.model)
        try update("review.offeredModels", \.review.offeredModels)
        try update("offeredModels", \.offeredModels)
        try update("models", \.models)
        try update("efforts", \.efforts)
        try update("maxEffort", \.maxEffort)
        try update("maxAgentTimeout", \.maxAgentTimeout)
        try update("agentTimeouts", \.agentTimeouts, render: { values in
            values.keys.sorted().map { "\($0): \(values[$0, default: 0])s" }.joined(separator: ", ")
        })
        if before.maxAgentTimeout != after.maxAgentTimeout || before.agentTimeouts != after.agentTimeouts {
            guard settings.maxAgentTimeout >= 60, settings.agentTimeouts.values.allSatisfy({
                $0 > 0 && $0 <= settings.maxAgentTimeout
            }) else { throw Rejection(reason: "Agent timeouts must be positive and within the longest allowed timeout.") }
        }
        try update("modelCatalog", \.modelCatalog)
        try update("githubAccount", \.githubAccount)
        return changes
    }
}
