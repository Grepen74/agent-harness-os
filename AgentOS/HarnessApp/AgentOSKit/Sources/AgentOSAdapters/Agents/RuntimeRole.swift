import AgentOSCore
import Foundation

public struct AgentRuntimeConfiguration: Sendable {
    public let model: String?
    public let effort: ReasoningEffort?
    public let fallbackModels: [String?]
    public let fallbackEfforts: [ReasoningEffort?]
    public let extraReadableDirectories: [URL]
    public let deniedTools: [String]
    public let protectedPaths: [String]
    public internal(set) var guardMode: AgentGuardMode
    var networkByRole: [AgentRole: AgentNetworkAccess] = [:]
    public let timeout: Duration

    public init(model: String?, effort: ReasoningEffort?, fallbackModels: [String?],
                fallbackEfforts: [ReasoningEffort?], extraReadableDirectories: [URL], deniedTools: [String],
                protectedPaths: [String], guardMode: AgentGuardMode, timeout: Duration) {
        self.model = model
        self.effort = effort
        self.fallbackModels = fallbackModels
        self.fallbackEfforts = fallbackEfforts
        self.extraReadableDirectories = extraReadableDirectories
        self.deniedTools = deniedTools
        self.protectedPaths = protectedPaths
        self.guardMode = guardMode
        self.timeout = timeout
    }
}

protocol RuntimeRole {
    var runtime: any AgentRuntime { get }
    var configuration: AgentRuntimeConfiguration { get }
    init(runtime: any AgentRuntime, configuration: AgentRuntimeConfiguration)
}

extension RuntimeRole {
    func run(_ prompt: String, as role: AgentRole, in directory: URL, log: URL?,
             task: AgentTask? = nil, agentContext: AgentContext = AgentContext(), includeComments: Bool = true,
             readableDirectories: [URL]? = nil, recordsSettings: Bool = true,
             networkRole: AgentRole? = nil) async throws -> AgentRuntimeResult {
        let directories = readableDirectories ?? configuration.extraReadableDirectories
        let scope = AgentWriteScope(directory: directory, task: task,
            extraReadableDirectories: directories, protectedPaths: configuration.protectedPaths)
        var model = configuration.model
        var effort = configuration.effort
        if let pin = AgentRunRecording.current?.pinnedSettings {
            model = pin.model.hasPrefix("the CLI's default") ? nil : pin.model
            effort = ReasoningEffort(rawValue: pin.effort)
        }
        let network = configuration.networkByRole[networkRole ?? role] ?? .none
        let result = try await runtime.run(.init(
            prompt: prompt, workingDirectory: directory, extraReadableDirectories: directories,
            model: model, fallbackModels: configuration.fallbackModels, effort: effort,
            fallbackEfforts: configuration.fallbackEfforts, deniedTools: configuration.deniedTools,
            protectedPaths: configuration.protectedPaths,
            guardRules: .init(mode: configuration.guardMode, role: role, scope: scope,
                              allowedNetworkHosts: network.hostPatterns),
            network: network, timeout: configuration.timeout,
            log: log, silent: task == nil, runID: task?.run, agentContext: task?.agentContext ?? agentContext,
            includeComments: includeComments))
        AgentRunRecording.current?.record(runtimeResult: result)
        if let usage = result.usage { AgentRunRecording.current?.record(usage: usage) }
        if recordsSettings, let settings = result.settings { AgentRunRecording.current?.record(fallback: settings) }
        switch result.outcome {
        case .finished: return result
        case .failed(let reason): throw AgentFailure(reason)
        case .timedOut(let reason): throw AgentFailure(reason, outOfTime: true)
        }
    }

    func writeReport(_ prompt: String, as role: AgentRole, for task: AgentTask,
                     includeComments: Bool = true) async throws -> AgentReport {
        _ = try await run(prompt, as: role, in: task.directory, log: task.log, task: task, includeComments: includeComments)
        return try AgentReportFile.take(from: task.directory)
    }
}

extension AgentWriteScope {
    init(directory: URL, task: AgentTask?, extraReadableDirectories: [URL], protectedPaths: [String]) {
        self.init(
            directory: directory,
            predictedPaths: task.map { $0.spec.predictedPaths.isEmpty ? $0.spec.touches : $0.spec.predictedPaths } ?? [],
            testArea: task?.testArea ?? "", testFolder: task?.testFolder ?? "",
            recordedTestFiles: task?.recordedTestFiles ?? [], testsLocked: task?.testsLocked ?? false,
            extraReadableDirectories: extraReadableDirectories, protectedPaths: protectedPaths,
            updatableTestAreas: task?.updatableTestAreas)
    }
}
