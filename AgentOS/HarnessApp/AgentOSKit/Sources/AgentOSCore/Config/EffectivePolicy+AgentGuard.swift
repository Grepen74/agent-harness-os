extension EffectivePolicy {
    mutating func resolveAgentGuard(minimum: AgentGuardMode, requested: String?) {
        var source = EffectiveSetting.Source.harness
        var note: String?
        policy.agentGuard = minimum
        if let requested {
            if let mode = AgentGuardMode(rawValue: requested) {
                if mode >= minimum {
                    policy.agentGuard = mode
                    source = .repo
                } else {
                    refuseAgentGuard("Repo config loosens agents.guard from \(minimum.rawValue) to \(requested)",
                                     "Choose \(minimum.rawValue) or stricter, or remove agents.guard.")
                    note = "repo asked for \(requested): refused"
                }
            } else {
                let known = AgentGuardMode.allCases.map(\.rawValue).joined(separator: ", ")
                refuseAgentGuard("Repo config has an unknown agents.guard value: \(requested)", "Known values: \(known).")
                note = "repo asked for \(requested): invalid"
            }
        }
        settings.append(EffectiveSetting(name: "Agent guard", value: policy.agentGuard.rawValue, source: source, note: note))
    }

    private mutating func refuseAgentGuard(_ title: String, _ detail: String) {
        problems.append(Finding(check: "config.policy", severity: .blocker, title: title, detail: detail,
                                suggestion: "Change \(RepoConfig.path); the repo may only make limits stricter."))
    }
}
