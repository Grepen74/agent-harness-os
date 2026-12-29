extension Reconciler {
    func setLeafTier(_ tier: LeafTier, on node: NodeState?, by author: Participant) async throws -> String {
        guard let node, node.spec.kind == .leaf else {
            throw Rejection(reason: "Tier labels apply only to leaves. Approve \(HarnessCommand.breakdown.label) first, then add a tier label to the leaf ticket.")
        }
        guard node.landedCommit == nil else {
            throw Rejection(reason: "This leaf has already landed. Open a follow-up ticket for further work.")
        }
        let signals = node.leafTier?.signals ?? .unknown
        try await write(node.id, by: author, [.leafTierRecorded(tier: tier, signals: signals, source: .person)])
        let state = await ledger.workingState()
        guard let updated = state.nodes[node.id], let comment = leafTierComment(for: updated, in: state) else {
            throw Rejection(reason: "This leaf's tier is no longer available. Check the breakdown before applying another label.")
        }
        if updated.effectiveLeafTier == tier { return comment }
        let nextPipeline = pipeline(forTier: tier, using: effectivePolicy(for: node.id, in: state))
        return comment + "\nThe current pipeline stays in effect until \(HarnessCommand.retest.label); "
            + "then this tier takes effect with `\(nextPipeline.rawValue)`."
    }

    func postLeafTier(for id: NodeID) async {
        let state = await ledger.workingState()
        guard let node = state.nodes[id], let comment = leafTierComment(for: node, in: state) else { return }
        await tracker.comment(on: node.ticket, comment)
    }

    private func leafTierComment(for node: NodeState, in state: WorkingState) -> String? {
        guard let record = node.leafTier else { return nil }
        let signals = record.signals.summary(includingFileCount: true)
        let details = switch record.source {
        case .estimate:
            signals
        case .floor:
            "\(signals); \(policy.raisingFloor(above: record.signals.tier, predictedPaths: node.spec.predictedPaths)?.reason ?? "path floor")"
        case .person:
            "source: person; estimated signals: \(signals)"
        }
        return """
            🎚 Tier: \(record.tier.rawValue) (\(details)) → \(pipeline(for: node, in: state).rawValue) (pipeline in effect).
            To override this tier, add an enabled label: `\(HarnessCommand.tierLow.label)`, `\(HarnessCommand.tierMedium.label)`, or `\(HarnessCommand.tierHigh.label)`.
            """
    }
}
