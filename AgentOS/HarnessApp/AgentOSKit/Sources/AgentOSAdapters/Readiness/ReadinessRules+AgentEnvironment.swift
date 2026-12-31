import AgentOSCore

extension ReadinessRules {
    static func agentEnvironmentFindings(_ policy: EffectivePolicy, environment: [String: String]) -> [Finding] {
        let tokens = EffectivePolicy.runtimeEnvironment(policy.agentRuntime).tokens
        let tool = policy.agentRuntime == "claude-code" ? "Claude Code" : "Copilot CLI"
        return tokens.compactMap { name in
            guard policy.agentEnvironment.allows(name), let value = environment[name], !value.isEmpty else {
                return nil
            }
            return Finding(
                check: "agents.environment", severity: .warning,
                title: "The agent's shell commands can read \(name)",
                detail: "\(name) is set in the harness environment and allowed for \(tool) agent runs.",
                suggestion: "Sign in with \(tool)'s own login and remove the entry that allows \(name) "
                    + "from agents.environment.allow, then rescan."
            )
        }
    }
}
