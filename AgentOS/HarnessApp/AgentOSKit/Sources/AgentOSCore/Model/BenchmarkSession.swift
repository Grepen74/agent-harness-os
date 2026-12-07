public struct BenchmarkSessionContext: Codable, Sendable {
    public let startedBy: String
    public let budget: RunBudget
    public let pipelineVariant: String
    public let harnessBuild: HarnessBuild
    // Re-encode legacy events as written so their ledger hashes still verify.
    private let legacyBudgetEncoding: Bool

    public var aiCreditBudget: Double? { budget.unit == .aiCredits ? budget.amount : nil }

    public init(startedBy: String, aiCreditBudget: Double, pipelineVariant: String, harnessBuild: HarnessBuild) {
        self.init(startedBy: startedBy, budget: RunBudget(amount: aiCreditBudget, unit: .aiCredits),
                  pipelineVariant: pipelineVariant, harnessBuild: harnessBuild)
    }

    public init(startedBy: String, budget: RunBudget, pipelineVariant: String, harnessBuild: HarnessBuild) {
        self.startedBy = startedBy
        self.budget = budget
        self.pipelineVariant = pipelineVariant
        self.harnessBuild = harnessBuild
        legacyBudgetEncoding = false
    }

    private enum CodingKeys: String, CodingKey {
        case startedBy, budget, aiCreditBudget, pipelineVariant, harnessBuild
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        startedBy = try fields.decode(String.self, forKey: .startedBy)
        pipelineVariant = try fields.decode(String.self, forKey: .pipelineVariant)
        harnessBuild = try fields.decode(HarnessBuild.self, forKey: .harnessBuild)
        if fields.contains(.budget) {
            budget = try fields.decode(RunBudget.self, forKey: .budget)
            legacyBudgetEncoding = false
        } else {
            budget = RunBudget(amount: try fields.decode(Double.self, forKey: .aiCreditBudget), unit: .aiCredits)
            legacyBudgetEncoding = true
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(startedBy, forKey: .startedBy)
        try fields.encode(pipelineVariant, forKey: .pipelineVariant)
        try fields.encode(harnessBuild, forKey: .harnessBuild)
        if legacyBudgetEncoding {
            try fields.encode(budget.amount, forKey: .aiCreditBudget)
        } else {
            try fields.encode(budget, forKey: .budget)
        }
    }
}

public enum BenchmarkGate: Sendable, Equatable {
    case breakdown, build, humanReview
}

public struct BenchmarkApproval: Sendable {
    public let gate: BenchmarkGate
    public let startedBy: String
}
