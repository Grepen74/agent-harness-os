/// The pipeline variant selected for leaf work.
public enum LeafPipeline: String, Codable, Sendable, CaseIterable {
    case relay
    case singleOwner = "single-owner"
}
