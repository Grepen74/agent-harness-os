import Foundation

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

    public func formatAmount(_ amount: Double) -> String {
        let value = String(amount)
        return "\(value.hasSuffix(".0") ? String(value.dropLast(2)) : value) \(label)"
    }

    public static func formatTotals(_ costs: [RunCostUnit: Double], missingRuns: Int = 0) -> String {
        let amounts = allCases.compactMap { unit -> String? in
            guard let amount = costs[unit] else { return nil }
            let style = FloatingPointFormatStyle<Double>.number
                .locale(Locale(identifier: "en_US_POSIX")).grouping(.never)
            let precision: NumberFormatStyleConfiguration.Precision = switch unit {
            case .aiCredits: .fractionLength(0...2)
            case .usd: .significantDigits(1...15)
            }
            return "\(amount.formatted(style.precision(precision))) \(unit.label)"
        }
        let totals = amounts.isEmpty ? "No recorded cost" : amounts.joined(separator: ", ")
        guard missingRuns > 0 else { return totals }
        let noun = missingRuns == 1 ? "run" : "runs"
        return "\(totals) (\(missingRuns) \(noun) without a reported cost)"
    }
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
