public struct BenchmarkSessionContext: Codable, Sendable {
    public let startedBy: String
    public let aiCreditBudget: Double
    public let pipelineVariant: String
    public let harnessBuild: HarnessBuild

    public init(startedBy: String, aiCreditBudget: Double, pipelineVariant: String, harnessBuild: HarnessBuild) {
        self.startedBy = startedBy
        self.aiCreditBudget = aiCreditBudget
        self.pipelineVariant = pipelineVariant
        self.harnessBuild = harnessBuild
    }
}

public enum BenchmarkGate: Sendable, Equatable {
    case breakdown, build, humanReview
}

public struct BenchmarkApproval: Sendable {
    public let gate: BenchmarkGate
    public let startedBy: String
}
