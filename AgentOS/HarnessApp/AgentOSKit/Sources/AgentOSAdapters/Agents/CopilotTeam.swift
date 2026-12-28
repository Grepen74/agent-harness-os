import AgentOSCore

// Keep the previous role names for callers using their prompt builders.
public typealias CopilotDecomposer = RuntimeDecomposer
public typealias CopilotTestAuthor = RuntimeTestAuthor
public typealias CopilotImplementer = RuntimeImplementer
public typealias CopilotOwner = RuntimeOwner
public typealias CopilotReviewer = RuntimeReviewer
public typealias CopilotDiagnoser = RuntimeDiagnoser

extension CopilotCLI {
    var runtimeConfiguration: AgentRuntimeConfiguration {
        .init(model: model, effort: effort, fallbackModels: fallbackModels, fallbackEfforts: [nil],
              extraReadableDirectories: extraDirectories, deniedTools: deniedTools, protectedPaths: protectedPaths,
              guardMode: agentGuard?.mode ?? .off, timeout: timeout)
    }

    static func answersBlock(_ clarifications: [Clarification]) -> String { RolePrompt.answersBlock(clarifications) }

    static func guessingRules(_ guesswork: Guesswork, repositoryConventions: Bool = false) -> String {
        RolePrompt.guessingRules(guesswork, repositoryConventions: repositoryConventions)
    }
}

extension RuntimeRole {
    init(cli: CopilotCLI) {
        self.init(runtime: CopilotRuntime(cli: cli), configuration: cli.runtimeConfiguration)
    }

    func withCopilotGuard(_ configuration: CopilotGuardConfiguration) -> Self {
        guard var cli = (runtime as? CopilotRuntime)?.cli, cli.agentGuard == nil else { return self }
        cli.agentGuard = configuration
        var roleConfiguration = self.configuration
        roleConfiguration.guardMode = configuration.mode
        return Self(runtime: CopilotRuntime(cli: cli), configuration: roleConfiguration)
    }
}

extension RuntimeRole {
    var cli: CopilotCLI { copilotCLI(for: runtime) }
}

extension RuntimeReviewer {
    public init(cli: CopilotCLI) {
        self.init(runtime: CopilotRuntime(cli: cli), configuration: cli.runtimeConfiguration)
    }

    public var cli: CopilotCLI { copilotCLI(for: runtime) }
}

extension RuntimeDiagnoser {
    public init(cli: CopilotCLI) {
        self.init(runtime: CopilotRuntime(cli: cli), configuration: cli.runtimeConfiguration)
    }

    public var cli: CopilotCLI { copilotCLI(for: runtime) }
}

private func copilotCLI(for runtime: any AgentRuntime) -> CopilotCLI {
    guard let runtime = runtime as? CopilotRuntime else {
        preconditionFailure("Copilot CLI configuration is only available for roles bound to CopilotRuntime.")
    }
    return runtime.cli
}

extension AgentTeam {
    /// One CLI configuration for every role, each with its own model and effort (nil: the CLI's default or `cli`'s).
    /// - `timeouts`: seconds per role (its raw value), e.g. `["testAuthor": 1800]`; others keep the CLI's.
    public static func copilot(_ cli: CopilotCLI, models: AgentModels = AgentModels(), efforts: AgentEfforts = AgentEfforts(),
                               timeouts: [String: Int] = [:], pipeline: LeafPipeline = .relay) -> AgentTeam {
        func forRole(_ role: AgentRole) -> CopilotCLI {
            var configured = cli
            configured.model = models[role] ?? cli.model
            configured.effort = efforts[role] ?? cli.effort
            if let seconds = timeouts[role.rawValue] { configured.timeout = .seconds(seconds) }
            // A configured model your account has lost: work on with the CLI's default rather than stop.
            if configured.model != nil, configured.fallbackModels.isEmpty { configured.fallbackModels = [nil] }
            return configured
        }
        let roles = Dictionary(uniqueKeysWithValues: AgentModels.roles.map { ($0, forRole($0)) })
        let implementer = forRole(.implementer)
        let decomposer = RuntimeDecomposer(cli: forRole(.decomposer))
        var team = AgentTeam(
            name: "Copilot CLI", decomposer: decomposer,
            testAuthor: RuntimeTestAuthor(cli: forRole(.testAuthor)), implementer: RuntimeImplementer(cli: implementer))
        team.runtime = decomposer.runtime
        if pipeline == .singleOwner { team.owner = RuntimeOwner(cli: implementer) }
        team.runSettings = { role in
            (role == .owner && pipeline == .singleOwner ? implementer : roles[role])?.runSettings()
        }
        return team
    }
}
