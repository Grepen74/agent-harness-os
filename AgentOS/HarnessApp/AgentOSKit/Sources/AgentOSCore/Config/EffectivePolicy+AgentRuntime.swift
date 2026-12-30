import Foundation

public enum ClaudeCodeModels {
    public static let aliases = ["sonnet", "opus", "haiku"]
    static let allowedDescription = "\(aliases.joined(separator: ", ")), or a full Claude model ID (e.g. claude-sonnet-4-6)"

    static func accepts(_ identifier: String) -> Bool {
        aliases.contains(identifier) || identifier.range(
            of: #"^claude-(?:(?:opus|sonnet|haiku)-[0-9]+(?:-[0-9]+)*|[0-9]+(?:-[0-9]+)*-(?:opus|sonnet|haiku)(?:-[0-9]{8})?)\z"#,
            options: .regularExpression) != nil
    }

    public static func defaultModel(for role: AgentRole) -> String {
        switch role {
        case .implementer, .owner: "opus"
        case .diagnoser: "haiku"
        case .decomposer, .testAuthor, .reviewer, .verifier: "sonnet"
        }
    }
}

extension EffectivePolicy {
    var usesClaudeCode: Bool { agentRuntime == "claude-code" }
    var agentProvider: String { usesClaudeCode ? "Claude Code" : HarnessSettings.agentProvider }

    mutating func resolveAgentRuntime(_ requested: String?) {
        var note: String?
        if let requested {
            switch requested {
            case "copilot", "claude-code":
                agentRuntime = requested
            default:
                note = "Repo runtime refused. See Readiness for details."
                problems.append(Finding(
                    check: "agents.runtime", severity: .blocker,
                    title: "Unsupported agents.runtime value: \(String(reflecting: requested))",
                    detail: "Allowed values: copilot, claude-code.",
                    suggestion: "Set agents.runtime to \"copilot\" or \"claude-code\", or remove it from \(RepoConfig.path), then rescan."))
            }
        }
        settings.append(EffectiveSetting(name: "Agent runtime", value: agentRuntime,
                                         source: requested == nil ? .harness : .repo, note: note))
    }
}
