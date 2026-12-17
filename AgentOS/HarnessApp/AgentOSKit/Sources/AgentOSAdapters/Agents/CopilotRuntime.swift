import AgentOSCore
import Foundation

public struct CopilotRuntime: AgentRuntime {
    private let executable: String
    private let environment: [String: String]
    private let guardStorage: URL
    private let guardCommand: URL
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(executable: String, environment: [String: String], guardStorage: URL, guardCommand: URL,
                now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.executable = executable
        self.environment = environment
        self.guardStorage = guardStorage
        self.guardCommand = guardCommand
        self.now = now
    }

    public func run(_ request: AgentRuntimeRequest) async -> AgentRuntimeResult {
        let deadline = now() + request.timeout
        let versionBudget = min(.seconds(10), now().duration(to: deadline))
        let version = if versionBudget > .zero {
            await CopilotRuntimeVersion.detect(executable: executable, in: request.workingDirectory,
                                               environment: environment, timeout: versionBudget) ?? "unknown"
        } else {
            "unknown"
        }
        var execution = CopilotExecution(deadline: deadline, now: now, runtimeVersion: version, environment: environment)
        // Copilot retries unsupported effort with its own default, regardless of the request's effort fallbacks.
        var cli = CopilotCLI(executable: executable, model: request.model, fallbackModels: request.fallbackModels,
                             effort: request.effort, timeout: request.timeout, deniedTools: request.deniedTools,
                             protectedPaths: request.protectedPaths)
        cli.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
        cli.cliSettings = CopilotCLI.defaultSettingsFile(cli.environment)
        cli.extraDirectories = request.extraReadableDirectories
        let rules = request.guardRules
        cli.agentGuard = CopilotGuardConfiguration(mode: rules.mode, storage: guardStorage, command: guardCommand)

        let outcome: AgentRuntimeOutcome
        do {
            _ = try await cli.runFallingBack(request.prompt, in: request.workingDirectory, log: request.log,
                                             silent: request.silent, guardContext: .init(role: rules.role, scope: rules.scope),
                                             execution: &execution)
            outcome = .finished
        } catch {
            let timedOut = execution.timedOut || (error as? AgentFailure)?.outOfTime == true
            outcome = timedOut ? .timedOut : .failed
            let diagnostic = String(describing: error)
            AgentLog.append(diagnostic, to: request.log, producedAt: .now, timeZone: .current)
            if execution.output.isEmpty { execution.output = diagnostic }
        }
        return AgentRuntimeResult(outcome: outcome, output: execution.output,
                                  usage: execution.credits.map { RunUsage(costs: [.aiCredits: $0]) },
                                  model: execution.model, effort: execution.effort,
                                  runtimeName: "copilot", runtimeVersion: version)
    }
}

struct CopilotExecution {
    let deadline: ContinuousClock.Instant
    let now: @Sendable () -> ContinuousClock.Instant
    var runtimeVersion: String?
    var environment: [String: String]?
    var output = ""
    var model: String?
    var effort: ReasoningEffort?
    var credits: Double?
    var timedOut = false
}
