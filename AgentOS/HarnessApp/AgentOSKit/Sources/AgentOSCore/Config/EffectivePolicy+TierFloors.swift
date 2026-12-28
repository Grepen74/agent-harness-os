extension EffectivePolicy {
    private static let tierFloorCheck = "config.tiers.floors"

    public var tierFloorProblems: [Finding] {
        problems.filter { $0.check == Self.tierFloorCheck }
    }

    mutating func resolveTierFloors(_ floors: [String: String]) {
        for (glob, name) in floors.sorted(by: { $0.key < $1.key }) {
            guard let tier = LeafTier(rawValue: name) else {
                problems.append(Finding(
                    check: Self.tierFloorCheck, severity: .blocker,
                    title: "Unknown tier '\(name)' in tiers.floors for \(glob)",
                    detail: "This floor is ignored.",
                    suggestion: "Use low, medium, or high in \(RepoConfig.path), or remove the floor and rescan."))
                continue
            }
            policy.tierFloors[glob] = tier
            settings.append(EffectiveSetting(name: "Tier floor: \(glob)", value: tier.rawValue, source: .repo, note: nil))
        }
    }
}
