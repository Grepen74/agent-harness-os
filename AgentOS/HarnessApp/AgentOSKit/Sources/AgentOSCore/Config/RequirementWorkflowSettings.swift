import Foundation

public struct RequirementWorkflowSettings: Codable, Sendable {
    public struct ReviewInstructions: Codable, Sendable {
        public let path: String
        public let blobID: String
        public let sha256: String
    }

    public let reviewLevel: ReviewLevel
    public let reviewAreas: [String: ReviewLevel]
    public let reviewMaxRounds: Int
    public let reviewerModel: String?
    public let guesswork: Guesswork
    public let pipeline: AgentPipeline
    public let agentRuns: [String: AgentRunSettings]
    public let reviewInstructions: ReviewInstructions?
    private let tierPipelines: [String: LeafPipeline]?

    init(policy: Policy, agentRuns: [String: AgentRunSettings], reviewInstructions: ReviewInstructions?) {
        reviewLevel = policy.review.level
        reviewAreas = policy.review.areas
        reviewMaxRounds = policy.review.maxRounds
        reviewerModel = policy.review.reviewer.model
        guesswork = policy.guesswork
        pipeline = policy.pipeline
        self.agentRuns = agentRuns
        self.reviewInstructions = reviewInstructions
        tierPipelines = policy.tierPipelines?.reduce(into: [:]) { $0[$1.key.rawValue] = $1.value }
    }

    func overlay(on current: Policy) -> Policy {
        var effective = current
        effective.review.level = reviewLevel
        effective.review.areas = reviewAreas
        effective.review.maxRounds = reviewMaxRounds
        effective.review.reviewer.model = reviewerModel
        effective.review.instructions = reviewInstructions?.path
        effective.guesswork = guesswork
        effective.pipeline = pipeline
        effective.tierPipelines = tierPipelines.map { rules in
            Dictionary(uniqueKeysWithValues: LeafTier.allCases.compactMap { tier in
                rules[tier.rawValue].map { (tier, $0) }
            })
        }
        return effective
    }
}

public struct RequirementWorkflowPin: Sendable {
    public let settings: RequirementWorkflowSettings
    public let fingerprint: String
    public let artifact: StoredArtifact?
}
