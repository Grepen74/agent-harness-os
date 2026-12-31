extension EffectivePolicy {
    public var agentNetworkByRole: [AgentRole: AgentNetworkAccess] {
        Dictionary(uniqueKeysWithValues: AgentRole.allCases.map { ($0, networkAccess(for: $0.rawValue)) })
    }

    public func networkAccess(for role: String) -> AgentNetworkAccess {
        agentNetwork[role] ?? overrideHarness.networkAccess(for: role)
    }

    mutating func resolveAgentNetwork(_ requested: [String: RepoNetworkValue]) {
        let roles = AgentNetworkAccess.roles
        let knownRoles = Set(roles.map(\.rawValue))
        for (role, value) in requested.sorted(by: { $0.key < $1.key }) where !knownRoles.contains(role) {
            refuseNetwork(role: role, detail: "Unknown agent role; requested \(value.display).")
        }

        for role in roles {
            let key = role.rawValue
            var note: String?
            if let value = requested[key] {
                do {
                    agentNetwork[key] = try value.narrowing(overrideHarness.networkAccess(for: key))
                } catch {
                    refuseNetwork(role: key, detail: error.description)
                    note = "Repo asked for \(value.display): refused"
                }
            }
            let hosts = networkAccess(for: key).hostList
            settings.append(EffectiveSetting(name: "\(role.job) network", value: hosts.isEmpty ? "none" : hosts,
                                             source: agentNetwork[key] == nil ? .harness : .repo, note: note))
        }
    }

    private mutating func refuseNetwork(role: String, detail: String) {
        problems.append(Finding(check: "config.policy", severity: .blocker,
                                title: "Repo config agents.network for \(role) is refused", detail: detail,
                                suggestion: "Remove this entry from \(RepoConfig.path), set it to none, or list only hosts covered by the role's harness setting."))
    }
}
