/// A proposed child, before it becomes a Work Node.
public struct ChildProposal: Codable, Sendable {
    public var title: String
    public var acceptanceCriteria: [String]
    /// Components it expects to change (the touch set, doc 08 §1).
    public var touches: [String]?
    /// Repository-relative files or directory prefixes this leaf expects to change.
    public var predictedPaths: [String]?
    public var tierSignals: LeafTierSignals?
    /// Existing test names or repository-relative test files whose expectations this child deliberately changes.
    public var affectedTests: [String]?
    public var dependsOn: [String]?
    /// 1-based positions of earlier children in the same breakdown that must land before this one is built.
    public var after: [Int]?
    /// Tests observations that require multiple siblings working together.
    public var integration: Bool?

    public init(title: String, acceptanceCriteria: [String], touches: [String]? = nil, dependsOn: [String]? = nil,
                after: [Int]? = nil, predictedPaths: [String]? = nil, affectedTests: [String]? = nil,
                integration: Bool? = nil, tierSignals: LeafTierSignals? = nil) {
        self.title = title
        self.acceptanceCriteria = acceptanceCriteria
        self.touches = touches
        self.predictedPaths = predictedPaths
        self.dependsOn = dependsOn
        self.affectedTests = affectedTests
        self.after = after
        self.integration = integration
        self.tierSignals = tierSignals
    }

    private enum CodingKeys: String, CodingKey {
        case title, acceptanceCriteria, touches, predictedPaths, tierSignals, affectedTests, dependsOn, after, integration
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        title = try fields.decode(String.self, forKey: .title)
        acceptanceCriteria = try fields.decode([String].self, forKey: .acceptanceCriteria)
        touches = try fields.decodeIfPresent([String].self, forKey: .touches)
        predictedPaths = try fields.decodeIfPresent([String].self, forKey: .predictedPaths)
        affectedTests = try fields.decodeIfPresent([String].self, forKey: .affectedTests)
        dependsOn = try fields.decodeIfPresent([String].self, forKey: .dependsOn)
        after = try fields.decodeIfPresent([Int].self, forKey: .after)
        integration = try fields.decodeIfPresent(Bool.self, forKey: .integration)
        if fields.contains(.tierSignals), try !fields.decodeNil(forKey: .tierSignals) {
            tierSignals = try LeafTierSignals.decodeProposal(from: fields.superDecoder(forKey: .tierSignals))
        } else {
            tierSignals = nil
        }
    }
}
