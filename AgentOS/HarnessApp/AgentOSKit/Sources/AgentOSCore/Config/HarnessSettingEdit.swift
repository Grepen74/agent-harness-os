public enum HarnessSettingEdit: Codable, Equatable, Sendable {
    case maxAttempts(from: Int, to: Int)
    case maxParallelAgents(from: Int, to: Int)
    case maxReworks(from: Int, to: Int)
    case maxAgentRuns(from: Int, to: Int)
    case landingBatchSize(from: Int, to: Int)
    case reviewerCommand(from: String?, to: String?)
    case preferences(from: HarnessSettings, to: HarnessSettings)

    var name: String {
        switch self {
        case .maxAttempts: "maxAttempts"
        case .maxParallelAgents: "maxParallelAgents"
        case .maxReworks: "maxReworks"
        case .maxAgentRuns: "maxAgentRuns"
        case .landingBatchSize: "landingBatchSize"
        case .reviewerCommand: "review.reviewer.command"
        case .preferences: "preferences"
        }
    }

    struct Rejection: Error {
        let reason: String
    }

    func apply(to settings: inout HarnessSettings) throws(Rejection) -> SettingsAuditChange? {
        switch self {
        case .maxAttempts(let from, let to):
            return try applyLimit(\.maxAttempts, from: from, to: to, allowed: 1...10, in: &settings)
        case .maxParallelAgents(let from, let to):
            return try applyLimit(\.maxParallelAgents, from: from, to: to, allowed: 1...8, in: &settings)
        case .maxReworks(let from, let to):
            return try applyLimit(\.maxReworks, from: from, to: to, allowed: 1...10, in: &settings)
        case .maxAgentRuns(let from, let to):
            return try applyLimit(\.maxAgentRuns, from: from, to: to, allowed: 2...50, in: &settings)
        case .landingBatchSize(let from, let to):
            return try applyLimit(\.landingBatchSize, from: from, to: to, allowed: 1...Int.max, in: &settings)
        case .reviewerCommand(let from, let to):
            guard settings.review.reviewer.command == from else { throw stale }
            guard from != to else { return nil }
            settings.review.reviewer.command = to
            return .secret(name: name)
        case .preferences:
            throw Rejection(reason: "Preference edits must be applied as a group.")
        }
    }

    private var stale: Rejection {
        Rejection(reason: "\(name) has changed since this edit was drafted. Refresh settings and try again.")
    }

    private func applyLimit(_ field: WritableKeyPath<HarnessSettings, Int>, from: Int, to: Int,
                            allowed: ClosedRange<Int>, in settings: inout HarnessSettings)
        throws(Rejection) -> SettingsAuditChange? {
        guard settings[keyPath: field] == from else { throw stale }
        guard allowed.contains(to) else {
            throw Rejection(reason: "\(name) must be in \(allowed). Choose a value in that range and try again.")
        }
        guard from != to else { return nil }
        settings[keyPath: field] = to
        return .value(name: name, oldValue: String(from), newValue: String(to))
    }
}

public enum SettingsAuditChange: Codable, Equatable, Sendable {
    case value(name: String, oldValue: String, newValue: String)
    case secret(name: String)

    var settingName: String {
        switch self {
        case .value(let name, _, _), .secret(let name): name
        }
    }

    var summary: String {
        switch self {
        case .value(let name, let oldValue, let newValue): "\(name): \(oldValue) → \(newValue)"
        case .secret(let name): "\(name): changed"
        }
    }
}
