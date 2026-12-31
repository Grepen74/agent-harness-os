import Foundation

public protocol AgentRuntime: Sendable {
    var name: String { get }
    /// The installed version to record for the session, or nil if it cannot be determined.
    func version(in directory: URL) -> String?
    func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult
}

public extension AgentRuntime {
    var name: String { "unknown" }
    func version(in directory: URL) -> String? { nil }
}

public struct AgentRuntimeGuardRules: Sendable {
    public let mode: AgentGuardMode
    public let role: AgentRole
    public let scope: AgentWriteScope
    public let allowedNetworkHosts: [String]

    public init(mode: AgentGuardMode, role: AgentRole, scope: AgentWriteScope, allowedNetworkHosts: [String] = []) {
        self.mode = mode
        self.role = role
        self.scope = scope
        self.allowedNetworkHosts = allowedNetworkHosts
    }
}

public struct AgentRuntimeRequest: Sendable {
    public let prompt: String
    public let workingDirectory: URL
    public let extraReadableDirectories: [URL]
    public let model: String?
    public let fallbackModels: [String?]
    public let effort: ReasoningEffort?
    public let fallbackEfforts: [ReasoningEffort?]
    public let deniedTools: [String]
    public let protectedPaths: [String]
    public let guardRules: AgentRuntimeGuardRules
    public let network: AgentNetworkAccess
    public let timeout: Duration
    public let log: URL?
    public let silent: Bool
    public let runID: RunID?
    public let agentContext: AgentContext
    public let includeComments: Bool

    public init(prompt: String, directory: URL) {
        self.init(prompt: prompt, workingDirectory: directory, extraReadableDirectories: [], model: nil,
                  fallbackModels: [], effort: nil, fallbackEfforts: [], deniedTools: [], protectedPaths: [],
                  guardRules: AgentRuntimeGuardRules(mode: .off, role: .implementer,
                      scope: AgentWriteScope(directory: directory, predictedPaths: [], testArea: "", testFolder: "",
                                             recordedTestFiles: [], testsLocked: false)),
                  timeout: .seconds(1200), log: nil, silent: false)
    }

    public init(prompt: String, workingDirectory: URL, extraReadableDirectories: [URL], model: String?,
                fallbackModels: [String?], effort: ReasoningEffort?, fallbackEfforts: [ReasoningEffort?],
                deniedTools: [String], protectedPaths: [String], guardRules: AgentRuntimeGuardRules,
                network: AgentNetworkAccess = .none,
                timeout: Duration, log: URL?, silent: Bool,
                runID: RunID? = nil, agentContext: AgentContext = AgentContext(), includeComments: Bool = true) {
        self.prompt = prompt
        self.workingDirectory = workingDirectory
        self.extraReadableDirectories = extraReadableDirectories
        self.model = model
        self.fallbackModels = fallbackModels
        self.effort = effort
        self.fallbackEfforts = fallbackEfforts
        self.deniedTools = deniedTools
        self.protectedPaths = protectedPaths
        self.guardRules = guardRules
        self.network = network
        self.timeout = timeout
        self.log = log
        self.silent = silent
        self.runID = runID
        self.agentContext = agentContext
        self.includeComments = includeComments
    }
}

public enum AgentRuntimeOutcome: Equatable, Sendable {
    case finished, failed(String), timedOut(String)

    var summary: String {
        switch self {
        case .finished: "finished"
        case .failed(let reason): "failed: \(reason)"
        case .timedOut(let reason): "timed out: \(reason)"
        }
    }
}

public struct AgentRuntimeResult: Sendable {
    public let outcome: AgentRuntimeOutcome
    public let output: String
    public let usage: RunUsage?
    /// Nil indicates the runtime's default, when its concrete selection is not reported.
    public let model: String?
    public let effort: ReasoningEffort?
    public let runtimeName: String
    public let runtimeVersion: String
    public let settings: AgentRunSettings?
    public let unavailableModels: [String]

    public init(output: String) {
        self.init(outcome: .finished, output: output, usage: nil, model: nil, effort: nil,
                  runtimeName: "unknown", runtimeVersion: "unknown")
    }

    public init(outcome: AgentRuntimeOutcome, output: String, usage: RunUsage?, model: String?,
                effort: ReasoningEffort?, runtimeName: String, runtimeVersion: String,
                settings: AgentRunSettings? = nil, unavailableModels: [String] = []) {
        self.outcome = outcome
        self.output = output
        self.usage = usage
        self.model = model
        self.effort = effort
        self.runtimeName = runtimeName
        self.runtimeVersion = runtimeVersion
        self.settings = settings ?? ((model != nil || effort != nil)
            ? AgentRunSettings(model: model ?? "default", effort: effort?.rawValue ?? "default") : nil)
        self.unavailableModels = unavailableModels
    }

}
