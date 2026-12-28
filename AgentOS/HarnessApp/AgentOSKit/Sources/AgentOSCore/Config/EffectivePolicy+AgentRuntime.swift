extension EffectivePolicy {
    mutating func resolveAgentRuntime(_ requested: String?) {
        var note: String?
        if let requested, requested != agentRuntime {
            let value = String(reflecting: requested)
            note = "Repo runtime refused. See Readiness for details."
            problems.append(Finding(
                check: "agents.runtime", severity: .blocker,
                title: "Unsupported agents.runtime value: \(value)",
                detail: "Allowed value: \(agentRuntime).",
                suggestion: "Set agents.runtime to \"\(agentRuntime)\" or remove it from \(RepoConfig.path), then rescan."))
        }
        settings.append(EffectiveSetting(name: "Agent runtime", value: agentRuntime,
                                         source: requested == nil ? .harness : .repo, note: note))
    }
}
