import Foundation

/// The write scope that can be passed to a separate hook process without serializing working state.
public struct AgentWriteScope: Codable, Sendable {
    public let directory: URL
    public let predictedPaths: [String]
    public let testArea: String
    public let testFolder: String
    public let recordedTestFiles: [String]
    public let testsLocked: Bool
    public let extraReadableDirectories: [URL]
    public let protectedPaths: [String]
    public let updatableTestAreas: [String]?

    public init(directory: URL, predictedPaths: [String], testArea: String, testFolder: String,
                recordedTestFiles: [String], testsLocked: Bool, extraReadableDirectories: [URL] = [],
                protectedPaths: [String] = [], updatableTestAreas: [String]? = nil) {
        self.directory = directory
        self.predictedPaths = predictedPaths
        self.testArea = testArea
        self.testFolder = testFolder
        self.recordedTestFiles = recordedTestFiles
        self.testsLocked = testsLocked
        self.extraReadableDirectories = extraReadableDirectories
        self.protectedPaths = protectedPaths
        self.updatableTestAreas = updatableTestAreas
    }
}

public enum AgentGuardDecision: String, Codable, Equatable, Sendable {
    case allow, warn, deny
}

public struct AgentGuardHit: Codable, Equatable, Sendable {
    public let hit: GuardHit
    public var rule: String { hit.rule }
    public var target: String { hit.target }
    public var decision: AgentGuardDecision { hit.decision == .deny ? .deny : .warn }

    public init(_ hit: GuardHit) { self.hit = hit }

    public init(from decoder: any Decoder) throws { hit = try GuardHit(from: decoder) }

    public func encode(to encoder: any Encoder) throws { try hit.encode(to: encoder) }
}

public enum AgentGuardRule {
    public struct Ruling: Sendable {
        public let decision: AgentGuardDecision
        public let rule: String?
        public let reason: String?
        public let target: String?
    }

    public static func evaluate(role: AgentRole, scope: AgentWriteScope, call: AgentToolCall,
                                allowedNetworkHosts: [String] = []) -> Ruling {
        let tests = TestWriteScope(testFolder: scope.testFolder, areas: scope.updatableTestAreas ?? [scope.testArea],
                                   recorded: scope.recordedTestFiles.isEmpty ? nil : Set(scope.recordedTestFiles),
                                   locked: scope.testsLocked, protectedPaths: scope.protectedPaths)
        // A locked owner is acting as the implementer. Copilot reviewers use the verification role.
        let writeRole: GuardRole = switch role {
        case .verifier: .reviewer
        case .owner where scope.testsLocked: .agent(.implementer)
        default: .agent(role)
        }
        let networkRole = role == .verifier ? AgentRole.reviewer : role
        let (decision, target) = GuardRule.evaluate(role: writeRole, directory: scope.directory,
                                                    extras: scope.extraReadableDirectories,
                                                    protectedPaths: scope.protectedPaths, tests: tests,
                                                    predicted: scope.predictedPaths, call: call,
                                                    network: (networkRole, .hosts(allowedNetworkHosts)))
        switch decision {
        case .allow: return Ruling(decision: .allow, rule: nil, reason: nil, target: nil)
        case .warn(let rule, let reason): return Ruling(decision: .warn, rule: rule, reason: reason, target: target)
        case .deny(let rule, let reason): return Ruling(decision: .deny, rule: rule, reason: reason, target: target)
        }
    }
}
