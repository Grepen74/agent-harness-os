import Foundation

extension Policy {
    func leafTierEvent(signals: LeafTierSignals, predictedPaths: [String]) -> EventKind {
        if let floor = raisingFloor(above: signals.tier, predictedPaths: predictedPaths) {
            return .leafTierRecorded(tier: floor.tier, signals: signals, source: .floor)
        }
        return .leafTierRecorded(tier: signals.tier, signals: signals, source: .estimate)
    }

    func raisingFloor(above estimate: LeafTier, predictedPaths: [String]) -> (tier: LeafTier, reason: String)? {
        let protected = protectedPathViolations(predictedPaths)
        let builtIn = (protected + predictedPaths.filter { Self.matchesFloorGlob(".agentos/**", path: $0) }).min()
        var floor: (tier: LeafTier, reason: String)?
        if estimate < .medium, let builtIn {
            floor = (.medium, "built-in floor for `\(builtIn)`")
        }
        for (glob, minimum) in tierFloors.sorted(by: { $0.key < $1.key }) where minimum > (floor?.tier ?? estimate) {
            if predictedPaths.contains(where: { Self.matchesFloorGlob(glob, path: $0) }) {
                floor = (minimum, "repo floor `\(glob)`")
            }
        }
        return floor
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
