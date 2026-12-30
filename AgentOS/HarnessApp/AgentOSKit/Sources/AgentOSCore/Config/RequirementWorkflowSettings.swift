import Foundation

public struct PinnedReviewInstructions: Codable, Sendable {
    public let path: String
    public let blobID: String
    public let sha256: String

    public init(path: String, blobID: String, sha256: String) {
        self.path = path
        self.blobID = blobID
        self.sha256 = sha256
    }

    public init(path: String, committed: CommittedWorkflowFile) {
        self.init(path: path, blobID: committed.blobID, sha256: Hashing.sha256(committed.contents))
    }
}

public struct RequirementWorkflowSettings: Codable, Sendable {
    public typealias ReviewInstructions = PinnedReviewInstructions

    public let reviewLevel: ReviewLevel
    public let reviewAreas: [String: ReviewLevel]
    public let reviewMaxRounds: Int
    public let reviewerModel: String?
    public let guesswork: Guesswork
    public let pipeline: AgentPipeline
    public let agentRuns: [String: AgentRunSettings]
    public let reviewInstructions: PinnedReviewInstructions?
    public var leafTestLayout: LeafTestLayout { pinnedLeafTestLayout ?? .ticket }
    private let pinnedLeafTestLayout: LeafTestLayout?
    private let tierPipelines: [String: LeafPipeline]?

    private enum CodingKeys: String, CodingKey {
        case reviewLevel, reviewAreas, reviewMaxRounds, reviewerModel, guesswork, pipeline
        case agentRuns, reviewInstructions, tierPipelines
        case pinnedLeafTestLayout = "leafTestLayout"
    }

    public init(policy: Policy, agentRuns: [String: AgentRunSettings], reviewInstructions: PinnedReviewInstructions?) {
        reviewLevel = policy.review.level
        reviewAreas = policy.review.areas
        reviewMaxRounds = policy.review.maxRounds
        reviewerModel = policy.review.reviewer.model
        guesswork = policy.guesswork
        pipeline = policy.pipeline
        self.agentRuns = agentRuns
        self.reviewInstructions = reviewInstructions
        pinnedLeafTestLayout = policy.leafTestLayout
        tierPipelines = policy.tierPipelines?.reduce(into: [:]) { $0[$1.key.rawValue] = $1.value }
    }

    public init(policy: Policy, team: AgentTeam, reviewInstructions: PinnedReviewInstructions?) {
        let runs = Dictionary(uniqueKeysWithValues: AgentRole.allCases.compactMap { role in
            team.runSettings?(role).map { (role.rawValue, $0) }
        })
        self.init(policy: policy, agentRuns: runs, reviewInstructions: reviewInstructions)
    }

    /// Projects the snapshot into a policy for display. It isn't a source of current safety settings.
    public var workflowPolicy: Policy {
        overlay(on: Policy(), tightenings: [:])
    }

    private static let reviewKey = "review.level"
    private static let areaPrefix = "review.areas."
    private static let guessworkKey = "agents.guesswork"

    func runSettings(for role: AgentRole) -> AgentRunSettings? {
        if let settings = agentRuns[role.rawValue] { return settings }
        guard role == .reviewer, let reviewerModel else { return nil }
        return AgentRunSettings(model: reviewerModel, effort: "unknown")
    }

    func overlay(on current: Policy, tightenings: [String: String]) -> Policy {
        var effective = current
        effective.review.level = reviewLevel
        effective.review.areas = reviewAreas
        effective.review.maxRounds = reviewMaxRounds
        effective.review.reviewer.model = reviewerModel
        effective.review.instructions = reviewInstructions?.path
        effective.guesswork = guesswork
        effective.pipeline = pipeline
        // Older pins did not override the repository's layout.
        if let pinnedLeafTestLayout { effective.leafTestLayout = pinnedLeafTestLayout }
        effective.tierPipelines = tierPipelines.map { rules in
            Dictionary(uniqueKeysWithValues: LeafTier.allCases.compactMap { tier in
                rules[tier.rawValue].map { (tier, $0) }
            })
        }
        for (setting, applied) in tightenings {
            switch setting {
            case Self.reviewKey:
                if let level = ReviewLevel(rawValue: applied) { effective.review.level = level }
            case Self.guessworkKey:
                if let level = Guesswork(rawValue: applied) { effective.guesswork = level }
            case let key where key.hasPrefix(Self.areaPrefix):
                if let level = ReviewLevel(rawValue: applied) {
                    effective.review.areas[String(key.dropFirst(Self.areaPrefix.count))] = level
                }
            default: break
            }
        }
        return effective
    }

    func tightenings(applying current: Policy, over effective: Policy) -> [EventKind] {
        var events: [EventKind] = []
        if current.review.level > effective.review.level {
            events.append(.workflowSettingTightened(setting: Self.reviewKey, pinnedValue: reviewLevel.rawValue,
                                                    appliedValue: current.review.level.rawValue))
        }
        for (area, level) in current.review.areas.sorted(by: { $0.key < $1.key }) {
            if let applied = effective.review.areas[area], level <= applied { continue }
            events.append(.workflowSettingTightened(setting: Self.areaPrefix + area, pinnedValue: reviewAreas[area]?.rawValue,
                                                    appliedValue: level.rawValue))
        }
        // Guesswork's ordering puts the strictest value first.
        if current.guesswork < effective.guesswork {
            events.append(.workflowSettingTightened(setting: Self.guessworkKey, pinnedValue: guesswork.rawValue,
                                                    appliedValue: current.guesswork.rawValue))
        }
        return events
    }
}

public struct RequirementWorkflowPin: Sendable {
    public let settings: RequirementWorkflowSettings
    public let fingerprint: String
    public let artifact: StoredArtifact?
}

extension NodeState {
    /// Applies this requirement's pin and any tightenings recorded since it was pinned.
    public func workflowPolicy(over current: Policy) -> Policy {
        requirementWorkflowPin?.settings.overlay(on: current, tightenings: workflowTightenings) ?? current
    }
}
