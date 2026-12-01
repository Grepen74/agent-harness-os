/// The pipeline variant selected for leaf work.
public enum AgentPipeline: String, Codable, Sendable, CaseIterable {
    case relay
    case singleOwner = "single-owner"
}

public typealias LeafPipeline = AgentPipeline
