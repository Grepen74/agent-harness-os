public struct RunBudget: Codable, Equatable, Sendable {
    public let amount: Double
    public let unit: RunCostUnit

    public init(amount: Double, unit: RunCostUnit) {
        self.amount = amount
        self.unit = unit
    }

    public var summary: String { unit.formatAmount(amount) }

    func isReached(in state: WorkingState) -> Bool {
        state.totalRecordedCosts[unit, default: 0] >= amount
    }
}
