import Foundation

extension Policy {
    func leafTierEvent(signals: LeafTierSignals, predictedPaths: [String]) -> EventKind {
        let estimate = signals.tier
        var tier = estimate
        if tier < .medium, !protectedPathViolations(predictedPaths).isEmpty
            || predictedPaths.contains(where: { Self.matchesFloorGlob(".agentos/**", path: $0) }) {
            tier = .medium
        }
        for (glob, minimum) in tierFloors where minimum > tier {
            if predictedPaths.contains(where: { Self.matchesFloorGlob(glob, path: $0) }) {
                tier = minimum
            }
        }
        return .leafTierRecorded(tier: tier, signals: signals, source: tier > estimate ? .floor : .estimate)
    }

    /// Match repository-relative paths: only a whole `**` component spans directories.
    private static func matchesFloorGlob(_ glob: String, path: String) -> Bool {
        let pattern = glob.components(separatedBy: "/")
        guard pattern.contains("**") else { return fnmatch(glob, path, FNM_PATHNAME) == 0 }

        let components = path.components(separatedBy: "/")
        // Each entry says whether the pattern so far matches that many leading path components.
        var matches = [true] + Array(repeating: false, count: components.count)
        for part in pattern {
            if part == "**" {
                for index in components.indices {
                    matches[index + 1] = matches[index + 1] || matches[index]
                }
            } else {
                for index in components.indices.reversed() {
                    matches[index + 1] = matches[index] && fnmatch(part, components[index], 0) == 0
                }
                matches[0] = false
            }
        }
        return matches[components.count]
    }
}
