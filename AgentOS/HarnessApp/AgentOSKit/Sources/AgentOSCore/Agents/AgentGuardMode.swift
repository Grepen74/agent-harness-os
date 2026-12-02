/// How the harness handles guard decisions. Repositories may only choose an equally strict or stricter mode.
public enum AgentGuardMode: String, Codable, Sendable, CaseIterable, Comparable {
    case off, warn, enforce

    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.off, .warn), (.off, .enforce), (.warn, .enforce): true
        default: false
        }
    }

    public func apply(to decision: AgentGuardDecision) -> AgentGuardDecision? {
        switch (self, decision) {
        case (.off, _): nil
        case (.warn, .deny(let rule, let reason)): .warn(rule: rule, reason: reason)
        default: decision
        }
    }
}
