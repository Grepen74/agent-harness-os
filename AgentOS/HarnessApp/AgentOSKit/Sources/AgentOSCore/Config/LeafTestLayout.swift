/// Where a leaf's acceptance tests are organized, chosen once when its first author run starts.
public enum LeafTestLayout: String, Codable, Sendable, Equatable {
    case ticket
    case feature
}

extension EffectivePolicy {
    mutating func resolveLeafTestLayout(_ raw: String?) {
        let layout = raw.flatMap(LeafTestLayout.init(rawValue:))
        policy.leafTestLayout = layout ?? .ticket
        if let raw, layout == nil {
            problems.append(Finding(
                check: "config.leafTests.layout", severity: .blocker,
                title: "Unknown leafTests.layout: \"\(raw)\"",
                detail: "Allowed values are \"ticket\" and \"feature\". The layout in effect remains \"ticket\".",
                suggestion: "Set leafTests.layout to \"ticket\" or \"feature\" in \(RepoConfig.path), or remove it to use the harness default."))
        }
        settings.append(EffectiveSetting(
            name: "Leaf acceptance-test layout", value: policy.leafTestLayout.rawValue,
            source: layout == nil ? .harness : .repo,
            note: raw != nil && layout == nil ? "invalid repo value; using the harness default" : nil))
    }
}
