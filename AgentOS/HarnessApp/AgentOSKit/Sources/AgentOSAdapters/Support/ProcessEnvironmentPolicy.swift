import AgentOSCore

extension ProcessRunner.EnvironmentPolicy {
    static func agent(_ allowlist: EnvironmentAllowlist, excluding excluded: Set<String> = []) -> Self {
        // Resolve repo removals and token exclusions before turning patterns into launch names.
        let names = ProcessRunner.parentEnvironment.keys
        return .agent(allowlist: names.filter { !$0.contains("*") && !excluded.contains($0) && allowlist.allows($0) }.sorted())
    }

    static func checks(_ allowlist: EnvironmentAllowlist) -> Self {
        .agent(allowlist, excluding: Set(CopilotRuntime.environmentTokens + ClaudeCodeRuntime.environmentTokens))
    }
}

extension EffectivePolicy {
    package static func resolveForLaunches(harness: HarnessSettings, repo: RepoConfig?, defaultBranch: String?) -> Self {
        resolve(harness: harness, repo: repo, defaultBranch: defaultBranch, runtimeEnvironment: runtimeEnvironment)
    }

    static func runtimeEnvironment(_ runtime: String) -> (settings: [String], tokens: [String]) {
        switch runtime {
        case "copilot": (CopilotRuntime.environmentSettings, CopilotRuntime.environmentTokens)
        case "claude-code": (ClaudeCodeRuntime.environmentSettings, ClaudeCodeRuntime.environmentTokens)
        default: ([], [])
        }
    }
}
