import Foundation

extension Reconciler {
    func agentConfiguration(_ run: RunID, role: AgentRole, settings: AgentRunSettings?,
                            node: NodeState? = nil, effective: Policy? = nil,
                            pinnedWorkflowFingerprint: String? = nil) throws -> [EventKind] {
        let applied = effective ?? policy
        let tier = node?.spec.kind == .leaf ? node?.effectiveLeafTier : nil
        let policyJSON: String
        if let supplied = effectivePolicyJSON {
            var object = try JSONSerialization.jsonObject(with: Data(supplied.utf8))
            let reviewChanged = applied.review.level != policy.review.level || applied.review.areas != policy.review.areas
                || applied.review.maxRounds != policy.review.maxRounds
            let guessworkChanged = applied.guesswork != policy.guesswork
            if reviewChanged || guessworkChanged {
                guard var fields = object as? [String: Any] else {
                    throw AgentFailure("The effective run policy must be a JSON object to record pinned settings.")
                }
                if reviewChanged {
                    var review = fields["review"] as? [String: Any] ?? [:]
                    review["level"] = applied.review.level.rawValue
                    review["areas"] = applied.review.areas.mapValues(\.rawValue)
                    review["maxRounds"] = applied.review.maxRounds
                    fields["review"] = review
                }
                if guessworkChanged { fields["guesswork"] = applied.guesswork.rawValue }
                object = fields
            }
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            policyJSON = String(decoding: data, as: UTF8.self)
        } else {
            policyJSON = String(decoding: Hashing.canonicalJSON(AgentWorkPolicy(applied)), as: UTF8.self)
        }
        let parts = RunConfigurationParts(
            harnessBuild: harnessBuild, effectivePolicyJSON: policyJSON, role: role,
            model: settings?.model ?? "unknown", effort: settings?.effort ?? "unknown",
            agentRuntimeName: agentRuntimeName, agentRuntimeVersion: agentRuntimeVersion,
            pipelineVariant: pipeline(for: node, using: applied).rawValue, tier: tier,
            pinnedWorkflowFingerprint: pinnedWorkflowFingerprint,
            network: role == .verifier ? nil : (networkByRole[role] ?? AgentNetworkAccess.none),
            shellNetworkEnforced: role == .verifier ? nil : false)
        return [Self.configurationRecorded(run, parts)]
    }

    func recordExecutedConfiguration(_ recording: AgentRunRecording, node: NodeID?, run: RunID) async throws {
        if let kind = await Self.executedConfigurationEvent(recording, ledger: ledger, run: run) {
            try await ledger.append([LedgerEvent(node: node, by: .reconciler, kind: kind)])
        }
    }

    static func executedConfigurationEvent(_ recording: AgentRunRecording, ledger: Ledger, run: RunID) async -> EventKind? {
        let executed = recording.executedConfiguration
        let network = recording.executedNetwork
        guard executed != nil || network != nil,
              let started = await ledger.workingState().runConfigurations[run]?.parts else { return nil }
        let parts = RunConfigurationParts(
            harnessBuild: started.harnessBuild, effectivePolicyJSON: started.effectivePolicyJSON, role: started.role,
            model: executed?.settings.model ?? started.model, effort: executed?.settings.effort ?? started.effort,
            agentRuntimeName: executed?.name ?? started.agentRuntimeName,
            agentRuntimeVersion: executed?.version ?? started.agentRuntimeVersion,
            pipelineVariant: started.pipelineVariant, tier: started.tier,
            pinnedWorkflowFingerprint: started.pinnedWorkflowFingerprint,
            network: network?.access ?? started.network,
            shellNetworkEnforced: network?.shellEnforced ?? started.shellNetworkEnforced)
        return parts == started ? nil : configurationRecorded(run, parts)
    }

    private static func configurationRecorded(_ run: RunID, _ parts: RunConfigurationParts) -> EventKind {
        .runConfigurationRecorded(run: run, fingerprint: Hashing.sha256(Hashing.canonicalJSON(parts)), parts: parts)
    }
}

private struct AgentWorkPolicy: Encodable {
    struct Review: Encodable {
        let level: ReviewLevel
        let areas: [String: ReviewLevel]
        let maxRounds: Int
    }

    let review: Review
    let guesswork: Guesswork
    let maxAttempts: Int
    let maxReworks: Int
    let maxAgentRuns: Int
    let maxParallelAgents: Int
    let landingBatchSize: Int
    let protectedPaths: [String]

    init(_ policy: Policy) {
        review = Review(level: policy.review.level, areas: policy.review.areas, maxRounds: policy.review.maxRounds)
        guesswork = policy.guesswork
        maxAttempts = policy.maxAttempts
        maxReworks = policy.maxReworks
        maxAgentRuns = policy.maxAgentRuns
        maxParallelAgents = policy.maxParallelAgents
        landingBatchSize = policy.landingBatchSize
        protectedPaths = policy.protectedPaths
    }
}
