extension Planner {
    static func leafTierSignals(
        for specs: [NodeSpec], from proposals: [ChildProposal], existingComponents: [String]
    ) -> [LeafTierSignals] {
        let touchSets = zip(specs, proposals).map { spec, proposal in
            proposal.touches.flatMap { $0.isEmpty ? nil : $0 } ?? spec.touches
        }
        return zip(zip(specs, proposals), touchSets).map { pair, touches in
            let (spec, proposal) = pair
            let estimate = proposal.tierSignals ?? .unknown
            let fileTier = predictedFileTier(
                spec.predictedPaths, originalPaths: proposal.predictedPaths ?? [],
                touches: spec.integration ? touchSets.flatMap { $0 } : touches,
                existingComponents: existingComponents)
            return LeafTierSignals(
                filesTouched: max(estimate.filesTouched, fileTier),
                newContract: estimate.newContract, designAmbiguity: estimate.designAmbiguity)
        }
    }

    private static func predictedFileTier(
        _ paths: [String], originalPaths: [String], touches: [String], existingComponents: [String]
    ) -> LeafTier {
        guard (1...5).contains(paths.count),
              originalPaths.allSatisfy({ !PredictedPath.normalize([$0]).isEmpty }) else { return .high }

        let configuredPaths = PredictedPath.normalize(existingComponents.filter { $0.contains("/") })
        let names = Set(touches.filter { !$0.contains("/") }.map(componentName))
        let declaredPaths = Set(PredictedPath.normalize(touches.filter { $0.contains("/") }))
            .union(configuredPaths.filter { path in
                path.split(separator: "/").last.map { names.contains(componentName($0)) } ?? false
            })
        let knownPaths = declaredPaths.union(configuredPaths)
        let configuredPathNames = Set(knownPaths.compactMap { $0.split(separator: "/").last.map(componentName) })
        let declaredNames = names.subtracting(configuredPathNames)
        let knownNames = declaredNames.union(existingComponents.filter { !$0.contains("/") }.map(componentName))
            .subtracting(configuredPathNames)
        let prefixes = knownPaths.union(PredictedPath.normalize(originalPaths.filter { $0.hasSuffix("/") }))
        var owners: Set<String> = []
        for path in paths {
            let segments = path.split(separator: "/")
            let isPrefix = prefixes.contains(path)
                || segments.last.map { knownNames.contains(componentName($0)) } == true
            let isGlob = path.contains(where: isGlobCharacter)
            if paths.count == 1, !isPrefix, !isGlob { return .low }

            // Only literal directories before the first wildcard establish a component.
            let directories = (isPrefix ? segments[...] : segments.dropLast())
                .prefix { !$0.contains(where: isGlobCharacter) }
            guard let index = directories.indices.reversed().first(where: {
                knownPaths.contains(directories[...$0].joined(separator: "/"))
                    || knownNames.contains(componentName(directories[$0]))
            }) else { return .high }
            let owner = directories[...index].joined(separator: "/")
            guard declaredPaths.contains(owner) || declaredNames.contains(componentName(directories[index])) else {
                return .high
            }
            owners.insert(owner)
            if owners.count > 1 { return .high }
        }
        return .medium
    }

    private static func componentName(_ name: some StringProtocol) -> String {
        ComponentName.from(String(name)).lowercased()
    }

    private static func isGlobCharacter(_ character: Character) -> Bool {
        character == "*" || character == "?" || character == "["
    }
}
