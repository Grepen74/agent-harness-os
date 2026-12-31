import Foundation

/// The model each agent role uses. nil means the agent CLI's own default.
/// The harness settings offer models and pick a default per role; a repo may only choose among the offered ones.
public typealias AgentModels = AgentRoleValues<String>

/// The reasoning effort each agent role uses. nil means the agent CLI's own default.
public typealias AgentEfforts = AgentRoleValues<ReasoningEffort>

/// One optional value per agent role.
public struct AgentRoleValues<Value: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    public var decomposer: Value?
    public var testAuthor: Value?
    public var implementer: Value?

    /// The roles that are agents (verification is plain checks run by the harness).
    public static var roles: [AgentRole] { [.decomposer, .testAuthor, .implementer] }

    public init(decomposer: Value? = nil, testAuthor: Value? = nil, implementer: Value? = nil) {
        self.decomposer = decomposer
        self.testAuthor = testAuthor
        self.implementer = implementer
    }

    public subscript(role: AgentRole) -> Value? {
        get {
            switch role {
            case .decomposer: decomposer
            case .testAuthor: testAuthor
            case .implementer: implementer
            case .owner, .verifier, .diagnoser, .reviewer: nil
            }
        }
        set {
            switch role {
            case .decomposer: decomposer = newValue
            case .testAuthor: testAuthor = newValue
            case .implementer: implementer = newValue
            case .owner, .verifier, .diagnoser, .reviewer: break
            }
        }
    }
}

/// How hard an agent thinks (`copilot --reasoning-effort`). Which levels a model supports depends on the model.
public enum ReasoningEffort: String, Codable, Sendable, CaseIterable, Comparable {
    case none, minimal, low, medium, high, xhigh, max

    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// The model and reasoning effort an agent run starts with, as recorded in the ledger and the agent's log.
public struct AgentRunSettings: Codable, Sendable, Equatable {
    /// The model, e.g. `gpt-6.1-sol`, or `the CLI's default (your setting: gpt-6.1-sol)` when the harness didn't
    /// choose one.
    public var model: String
    public var effort: String
    /// Set when the run fell back to these from what it started with: why, e.g. the model doesn't support the effort.
    public var fallback: String?

    public init(model: String, effort: String, fallback: String? = nil) {
        self.model = model
        self.effort = effort
        self.fallback = fallback
    }
}

/// Where an agent adapter reports usage, fallback settings, guard hits and activity for the harness.
/// The harness sets one around each agent run it records.
public final class AgentRunRecording: @unchecked Sendable {
    @TaskLocal public static var current: AgentRunRecording?

    private let lock = NSLock()
    private var settings: AgentRunSettings?
    private var execution: (name: String, version: String, settings: AgentRunSettings)?
    private var networkExecution: (access: AgentNetworkAccess, shellEnforced: Bool)?
    private var totalUsage: RunUsage?
    private var hits: [AgentGuardHit] = []
    private var activities: [String] = []
    private var runtimeResult: AgentRuntimeResult?
    public let runID: RunID?
    public let runtimeVersion: String?
    public let pinnedSettings: AgentRunSettings?

    public init(runID: RunID? = nil, runtimeVersion: String? = nil, pinnedSettings: AgentRunSettings? = nil) {
        self.runID = runID
        self.runtimeVersion = runtimeVersion
        self.pinnedSettings = pinnedSettings
    }

    public var activity: [String] { lock.withLock { activities } }

    var finalRuntimeResult: AgentRuntimeResult? { lock.withLock { runtimeResult } }

    public func record(runtimeResult: AgentRuntimeResult) {
        lock.withLock { self.runtimeResult = runtimeResult }
    }

    public func record(activity message: String) {
        lock.withLock {
            if !activities.contains(message) { activities.append(message) }
        }
    }

    public var guardHits: [AgentGuardHit] { lock.withLock { hits } }

    public func record(guardHit: GuardHit) { lock.withLock { hits.append(AgentGuardHit(guardHit)) } }

    public func record(guardHits: [AgentGuardHit]) { lock.withLock { hits.append(contentsOf: guardHits) } }

    /// Settings reported by the agent, including any fallback from the initial selection.
    public var fellBack: AgentRunSettings? { lock.withLock { settings } }

    public func record(fallback settings: AgentRunSettings) { lock.withLock { self.settings = settings } }

    /// Report the runtime's actual configuration when it can determine how the run executed.
    public func record(configuration result: AgentRuntimeResult) {
        guard let settings = result.settings else { return }
        lock.withLock { execution = (result.runtimeName, result.runtimeVersion, settings) }
    }

    var executedConfiguration: (name: String, version: String, settings: AgentRunSettings)? {
        lock.withLock { execution }
    }

    /// Shell rules count as enforced only if they were enforced on every launched attempt.
    public func record(network: AgentNetworkAccess, shellNetworkEnforced: Bool) {
        lock.withLock {
            let previous = networkExecution?.shellEnforced ?? true
            networkExecution = (network, previous && shellNetworkEnforced)
        }
    }

    var executedNetwork: (access: AgentNetworkAccess, shellEnforced: Bool)? {
        lock.withLock { networkExecution }
    }

    /// Incremental usage for this run; an explicit zero is still a report.
    public func record(usage: RunUsage) {
        guard !usage.isEmpty else { return }
        lock.withLock {
            if totalUsage == nil { totalUsage = usage }
            else { totalUsage?.add(usage) }
        }
    }

    /// Report incremental AI credits without a token count.
    public func record(credits: Double) { record(usage: RunUsage(costs: [.aiCredits: credits])) }

    /// Total reported usage across attempts, including nested reviews; nil when none was reported.
    public var usage: RunUsage? { lock.withLock { totalUsage } }

    public var aiCredits: Double? { usage?.costs[.aiCredits] }
}

extension AgentRole {
    /// What the role does, for settings and panes.
    public var job: String {
        switch self {
        case .decomposer: "Breakdown"
        case .testAuthor: "Acceptance tests"
        case .implementer: "Implementation"
        case .owner: "Acceptance tests and implementation"
        case .verifier: "Verification"
        case .diagnoser: "Diagnosis"
        case .reviewer: "Review"
        }
    }
}
