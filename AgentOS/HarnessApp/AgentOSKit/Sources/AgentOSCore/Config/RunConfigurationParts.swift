import Foundation

/// The run configuration, refined with actual runtime settings when reported.
public struct RunConfigurationParts: Codable, Sendable, Equatable {
    public let harnessBuild: HarnessBuild
    public let effectivePolicyJSON: String
    public let role: AgentRole
    public let model: String
    public let effort: String
    public let agentRuntimeName: String
    public let agentRuntimeVersion: String
    public let pipelineVariant: String
    public let tier: LeafTier?
    public let pinnedWorkflowFingerprint: String?
    public let network: AgentNetworkAccess?
    public let shellNetworkEnforced: Bool?
    private var legacyHarnessBuild: String?

    public init(harnessBuild: HarnessBuild, effectivePolicyJSON: String, role: AgentRole, model: String,
                effort: String, agentRuntimeName: String, agentRuntimeVersion: String,
                pipelineVariant: String, tier: LeafTier? = nil, pinnedWorkflowFingerprint: String? = nil,
                network: AgentNetworkAccess? = nil, shellNetworkEnforced: Bool? = nil) {
        self.harnessBuild = harnessBuild
        self.effectivePolicyJSON = effectivePolicyJSON
        self.role = role
        self.model = model
        self.effort = effort
        self.agentRuntimeName = agentRuntimeName
        self.agentRuntimeVersion = agentRuntimeVersion
        self.pipelineVariant = pipelineVariant
        self.tier = tier
        self.pinnedWorkflowFingerprint = pinnedWorkflowFingerprint
        self.network = network
        self.shellNetworkEnforced = shellNetworkEnforced
    }

    private enum CodingKeys: String, CodingKey {
        case harnessBuild, effectivePolicyJSON, role, model, effort
        case agentRuntimeName, agentRuntimeVersion, pipelineVariant, tier
        case pinnedWorkflowFingerprint, network, shellNetworkEnforced
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let build: HarnessBuild
        var legacyBuild: String?
        do {
            build = try container.decode(HarnessBuild.self, forKey: .harnessBuild)
        } catch DecodingError.typeMismatch {
            let value = try container.decode(String.self, forKey: .harnessBuild)
            build = HarnessBuild(legacyValue: value)
            legacyBuild = value
        }
        self.init(
            harnessBuild: build,
            effectivePolicyJSON: try container.decode(String.self, forKey: .effectivePolicyJSON),
            role: try container.decode(AgentRole.self, forKey: .role),
            model: try container.decode(String.self, forKey: .model),
            effort: try container.decode(String.self, forKey: .effort),
            agentRuntimeName: try container.decode(String.self, forKey: .agentRuntimeName),
            agentRuntimeVersion: try container.decode(String.self, forKey: .agentRuntimeVersion),
            pipelineVariant: try container.decode(String.self, forKey: .pipelineVariant),
            tier: try container.decodeIfPresent(LeafTier.self, forKey: .tier),
            pinnedWorkflowFingerprint: try container.decodeIfPresent(String.self, forKey: .pinnedWorkflowFingerprint),
            network: try container.decodeIfPresent(AgentNetworkAccess.self, forKey: .network),
            shellNetworkEnforced: try container.decodeIfPresent(Bool.self, forKey: .shellNetworkEnforced)
        )
        legacyHarnessBuild = legacyBuild
    }

    public func encode(to encoder: any Encoder) throws {
        // Hash verification must re-encode previously recorded payloads in their original shape.
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let legacyHarnessBuild {
            try container.encode(legacyHarnessBuild, forKey: .harnessBuild)
        } else {
            try container.encode(harnessBuild, forKey: .harnessBuild)
        }
        try container.encode(effectivePolicyJSON, forKey: .effectivePolicyJSON)
        try container.encode(role, forKey: .role)
        try container.encode(model, forKey: .model)
        try container.encode(effort, forKey: .effort)
        try container.encode(agentRuntimeName, forKey: .agentRuntimeName)
        try container.encode(agentRuntimeVersion, forKey: .agentRuntimeVersion)
        try container.encode(pipelineVariant, forKey: .pipelineVariant)
        try container.encodeIfPresent(tier, forKey: .tier)
        try container.encodeIfPresent(pinnedWorkflowFingerprint, forKey: .pinnedWorkflowFingerprint)
        try container.encodeIfPresent(network, forKey: .network)
        try container.encodeIfPresent(shellNetworkEnforced, forKey: .shellNetworkEnforced)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.harnessBuild == rhs.harnessBuild
            && lhs.effectivePolicyJSON == rhs.effectivePolicyJSON
            && lhs.role == rhs.role && lhs.model == rhs.model && lhs.effort == rhs.effort
            && lhs.agentRuntimeName == rhs.agentRuntimeName && lhs.agentRuntimeVersion == rhs.agentRuntimeVersion
            && lhs.pipelineVariant == rhs.pipelineVariant && lhs.tier == rhs.tier
            && lhs.pinnedWorkflowFingerprint == rhs.pinnedWorkflowFingerprint
            && lhs.network == rhs.network && lhs.shellNetworkEnforced == rhs.shellNetworkEnforced
    }
}
