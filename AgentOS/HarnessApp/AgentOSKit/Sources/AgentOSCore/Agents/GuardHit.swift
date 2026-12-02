/// An effective guard decision after applying the run's guard mode.
public struct GuardHit: Codable, Equatable, Sendable {
    public enum Decision: String, Codable, Sendable {
        case deny, warn
    }

    public let rule: String
    public let target: String
    public let decision: Decision
    public let reason: String

    public init(rule: String, target: String, decision: Decision, reason: String) {
        self.rule = rule
        self.target = target
        self.decision = decision
        self.reason = reason
    }
}
