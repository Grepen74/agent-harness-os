/// Cost units are independent; amounts in different units are not interchangeable.
// Coding keys keep the per-unit dictionary ordered by canonical JSON for ledger hashing.
public enum RunCostUnit: String, Codable, Hashable, Sendable, CodingKeyRepresentable, CaseIterable {
    case aiCredits, usd

    private var label: String {
        switch self {
        case .aiCredits: "AI credits"
        case .usd: "USD"
        }
    }

    fileprivate func describe(_ amount: Double) -> String { "\(amount) \(label)" }
}

public struct RunUsage: Codable, Equatable, Sendable {
    public private(set) var costs: [RunCostUnit: Double]
    public private(set) var inputTokens: Int?
    public private(set) var outputTokens: Int?

    public init(costs: [RunCostUnit: Double] = [:], inputTokens: Int? = nil, outputTokens: Int? = nil) {
        self.costs = costs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    var isEmpty: Bool { costs.isEmpty && inputTokens == nil && outputTokens == nil }

    mutating func add(_ report: RunUsage) {
        costs.merge(report.costs, uniquingKeysWith: +)
        if let input = report.inputTokens { inputTokens = (inputTokens ?? 0) + input }
        if let output = report.outputTokens { outputTokens = (outputTokens ?? 0) + output }
    }

    func summary(for run: RunID) -> String {
        let amounts = RunCostUnit.allCases.compactMap { unit in costs[unit].map(unit.describe) }
        var tokens: [String] = []
        if let inputTokens { tokens.append("\(inputTokens) input tokens") }
        if let outputTokens { tokens.append("\(outputTokens) output tokens") }
        if amounts.isEmpty {
            return tokens.isEmpty ? "\(run) reported no usage" : "\(run) used \(tokens.joined(separator: ", "))"
        }
        let cost = amounts.joined(separator: ", ")
        return tokens.isEmpty ? "\(run) used \(cost)" : "\(run) used \(cost) (\(tokens.joined(separator: ", ")))"
    }
}
