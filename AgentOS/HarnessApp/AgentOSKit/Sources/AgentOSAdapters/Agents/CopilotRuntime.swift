import AgentOSCore
import Foundation

public struct CopilotRuntime: AgentRuntime {
    public var name: String { "copilot" }
    public var environmentSettings: [String] { Self.environmentSettings }
    public var environmentTokens: [String] { Self.environmentTokens }
    static let environmentSettings = ["COPILOT_HOME", "COPILOT_MODEL"]
    static let environmentTokens = ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"]
    let cli: CopilotCLI
    private let launchEnvironment: [String: String]?
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(executable: String, environment: [String: String], guardStorage: URL, guardCommand: URL,
                now: @escaping @Sendable () -> ContinuousClock.Instant) {
        var cli = CopilotCLI(executable: executable)
        cli.environment = ProcessRunner.parentEnvironment.merging(environment) { _, value in value }
        cli.cliSettings = CopilotCLI.defaultSettingsFile(cli.environment)
        cli.agentGuard = .init(mode: .enforce, storage: guardStorage, command: guardCommand)
        self.cli = cli
        self.launchEnvironment = environment
        self.now = now
    }

    init(cli: CopilotCLI) {
        self.cli = cli
        self.launchEnvironment = nil
        self.now = { .now }
    }

    public func version(in directory: URL) -> String? {
        CopilotRuntimeVersion.read(executable: cli.executable, in: directory,
                                  allowlist: cli.environmentAllowlist, environment: launchEnvironment ?? [:])
    }

    public func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
        let deadline = now() + request.timeout
        let versionBudget = min(.seconds(10), now().duration(to: deadline))
        let version = if let launchEnvironment {
            if versionBudget > .zero {
                await CopilotRuntimeVersion.detect(executable: cli.executable, in: request.workingDirectory,
                                                   environmentPolicy: .agent(cli.environmentAllowlist),
                                                   environment: launchEnvironment, timeout: versionBudget) ?? "unknown"
            } else {
                "unknown"
            }
        } else {
            AgentRunRecording.current?.runtimeVersion ?? "unknown"
        }
        var execution = CopilotExecution(deadline: deadline, now: now,
                                         runtimeVersion: launchEnvironment == nil ? nil : version,
                                         environment: launchEnvironment, reportsThroughResult: true)
        // Copilot retries unsupported effort with its own default, regardless of the request's effort fallbacks.
        var cli = cli
        cli.model = request.model
        cli.fallbackModels = request.fallbackModels
        cli.effort = request.effort
        cli.timeout = request.timeout
        cli.deniedTools = request.deniedTools
        cli.protectedPaths = request.protectedPaths
        cli.extraDirectories = request.extraReadableDirectories
        if let guardConfig = cli.agentGuard {
            cli.agentGuard = .init(mode: request.guardRules.mode, storage: guardConfig.storage, command: guardConfig.command)
        }

        let outcome: AgentRuntimeOutcome
        let unavailableModels: [String]
        do {
            let run = try await cli.runFallingBack(
                request.prompt, in: request.workingDirectory, log: request.log, silent: request.silent,
                agentContext: request.agentContext, includeComments: request.includeComments,
                guardContext: .init(role: request.guardRules.role, scope: request.guardRules.scope, runID: request.runID),
                execution: &execution)
            unavailableModels = run.unavailableModels
            outcome = .finished
        } catch {
            if error is WorkspaceProblem || error is CancellationError {
                if let usage = execution.usage { AgentRunRecording.current?.record(usage: usage) }
                throw error
            }
            unavailableModels = []
            let diagnostic = String(describing: error)
            let timedOut = execution.timedOut || (error as? AgentFailure)?.outOfTime == true
            outcome = timedOut ? .timedOut(diagnostic) : .failed(diagnostic)
            AgentLog.append(diagnostic, to: request.log, producedAt: .now, timeZone: .current)
            if execution.output.isEmpty { execution.output = diagnostic }
        }
        return AgentRuntimeResult(outcome: outcome, output: execution.output, usage: execution.usage,
                                  model: execution.model, effort: execution.effort,
                                  runtimeName: name, runtimeVersion: version, settings: execution.settings,
                                  unavailableModels: unavailableModels)
    }
}

struct CopilotExecution {
    let deadline: ContinuousClock.Instant
    let now: @Sendable () -> ContinuousClock.Instant
    var runtimeVersion: String?
    var environment: [String: String]?
    var reportsThroughResult = false
    var output = ""
    var model: String?
    var effort: ReasoningEffort?
    var credits: Double?
    var usage: RunUsage? { credits.map { RunUsage(costs: [.aiCredits: $0]) } }
    var settings: AgentRunSettings?
    var timedOut = false
}
