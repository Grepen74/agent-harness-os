import AgentOSCore
import Foundation

extension AgentTeam {
    static func claudeCode(_ runtime: any AgentRuntime, policy: EffectivePolicy) -> AgentTeam {
        let networkByRole = policy.agentNetworkByRole
        func configuration(_ role: AgentRole) -> AgentRuntimeConfiguration {
            let modelRole: AgentRole = role == .owner ? .implementer : role
            let review = policy.policy.review
            let model = (role == .reviewer ? review.reviewer.model : policy.agentModels[modelRole])
                ?? ClaudeCodeModels.defaultModel(for: role)
            let fallbackModels = role == .reviewer && !review.reviewerFallbacks.isEmpty
                ? review.reviewerFallbacks : ClaudeCodeModels.aliases.filter { $0 != model }.map(Optional.some)
            let readOnlyTools: [String] = switch role {
            case .reviewer: ["write", "git"]
            case .diagnoser: ["write", "shell"]
            default: []
            }
            var configuration = AgentRuntimeConfiguration(
                model: model, effort: policy.agentEfforts[modelRole], fallbackModels: fallbackModels,
                fallbackEfforts: [nil], extraReadableDirectories: [], deniedTools: policy.deniedTools + readOnlyTools,
                protectedPaths: policy.protectedPaths, guardMode: policy.policy.agentGuard,
                timeout: .seconds(policy.agentTimeouts[modelRole.rawValue]
                    ?? EffectivePolicy.defaultAgentTimeouts[modelRole.rawValue] ?? 1200))
            configuration.networkByRole = networkByRole
            return configuration
        }

        let decomposer = configuration(.decomposer)
        let testAuthor = configuration(.testAuthor)
        let implementer = configuration(.implementer)
        let owner = configuration(.owner)
        let reviewer = configuration(.reviewer)
        let diagnoser = configuration(.diagnoser)
        let reviewCommand = policy.policy.review.reviewer.command
        var team = AgentTeam(
            name: "Claude Code",
            decomposer: RuntimeDecomposer(runtime: runtime, configuration: decomposer),
            testAuthor: RuntimeTestAuthor(runtime: runtime, configuration: testAuthor),
            implementer: RuntimeImplementer(runtime: runtime, configuration: implementer))
        team.owner = RuntimeOwner(runtime: runtime, configuration: owner)
        team.reviewer = reviewCommand.map { CommandReviewer(command: $0) as any Reviewer }
            ?? RuntimeReviewer(runtime: runtime, configuration: reviewer)
        team.diagnoser = RuntimeDiagnoser(runtime: runtime, configuration: diagnoser)
        team.runtime = runtime
        team.runSettings = { role in
            let configured: AgentRuntimeConfiguration
            switch role {
            case .decomposer: configured = decomposer
            case .testAuthor: configured = testAuthor
            case .implementer: configured = implementer
            case .owner: configured = owner
            case .reviewer where reviewCommand == nil: configured = reviewer
            case .diagnoser: configured = diagnoser
            case .reviewer, .verifier: return nil
            }
            return AgentRunSettings(model: configured.model ?? "default", effort: configured.effort?.rawValue ?? "default")
        }
        return team
    }
}
