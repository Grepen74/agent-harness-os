extension EffectivePolicy {
    private static let tierPipelineCheck = "config.tiers.pipeline"

    public var tierPipelineProblems: [Finding] {
        problems.filter { $0.check == Self.tierPipelineCheck }
    }

    mutating func resolveTierPipelines(_ requested: [String: String]?, harness: LeafPipeline,
                                       globalSource: EffectiveSetting.Source) {
        if let requested {
            policy.tierPipelines = [:]
            for name in requested.keys.sorted() where LeafTier(rawValue: name) == nil {
                refuseTierPipeline("Unknown tier '\(name)' in tiers.pipeline",
                                   "Use low, medium or high as the tier name.")
            }
        }

        for tier in LeafTier.allCases {
            var source: EffectiveSetting.Source = requested == nil ? globalSource : .harness
            var note: String?
            if let value = requested?[tier.rawValue] {
                switch LeafPipeline(rawValue: value) {
                case .relay:
                    policy.tierPipelines?[tier] = .relay
                    source = .repo
                case .singleOwner where harness == .relay:
                    note = "Repo asked for \(value): refused because the harness requires relay."
                    refuseTierPipeline("Refused \(tier.rawValue) tier pipeline '\(value)'",
                                       "The harness requires relay. Set this tier to relay or remove the entry.")
                case .singleOwner where policy.pipeline == .relay:
                    source = globalSource
                    note = "Repo asked for \(value): using relay from repo-wide agents.pipeline."
                case .singleOwner:
                    policy.tierPipelines?[tier] = .singleOwner
                    source = .repo
                case nil:
                    note = "Repo asked for \(value): unknown pipeline; using relay."
                    refuseTierPipeline("Unknown \(tier.rawValue) tier pipeline '\(value)'",
                                       "Use relay or single-owner. This tier uses relay until then.")
                }
            } else {
                note = requested == nil ? "Inherits agents.pipeline." : "Omitted tier defaults to relay."
            }
            settings.append(EffectiveSetting(name: "\(tier.rawValue.capitalized) tier pipeline",
                                             value: policy.pipeline(for: tier).rawValue, source: source, note: note))
        }
    }

    private mutating func refuseTierPipeline(_ title: String, _ detail: String) {
        problems.append(Finding(check: Self.tierPipelineCheck, severity: .blocker, title: title, detail: detail,
                                suggestion: "Update tiers.pipeline in \(RepoConfig.path), then rescan."))
    }
}
